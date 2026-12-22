"""Offline Apple Accounts contracts. Never contact Apple or touch real Keychain items."""
from datetime import datetime, timezone, timedelta
import io
import json
from pathlib import Path
import plistlib
import tempfile
from types import SimpleNamespace as Row
import unittest
from unittest.mock import AsyncMock, Mock, patch
import device_tools as dt
from test_quick_install import TEAM, TARGET, TEAM_ROW, IDENTITY, SERIAL, dev_profile


class AccountTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.team=Row(identifier=TEAM,name='Example',is_free=True)
        self.session=Row(dsid='test',gs_token='dummy',token_expiry=datetime.now(timezone.utc)+timedelta(days=1))
        self.store=Mock()
        self.store.load_session.return_value=self.session
        self.api=Mock()
        self.api.authenticate.return_value=self.session
        self.api.fetch_teams.return_value=[self.team]
        self.api.fetch_devices.return_value=[Row(identifier=SERIAL)]
        self.api.fetch_app_ids.return_value=[Row(bundle_identifier=TARGET)]
        self.api.fetch_provisioning_profile.return_value=Row(team_identifier=TEAM,data=b'profile')
        self.args=Row(action='account-login')
        self.enterContext(patch.object(dt,'account_store',return_value=self.store))
        self.enterContext(patch.object(dt,'account_client',return_value=self.api))
        self.emit=self.enterContext(patch.object(dt,'emit'))
        self.teams=self.enterContext(patch.object(dt,'signing_teams',AsyncMock(return_value=[TEAM_ROW])))
        self.generate=self.enterContext(patch.object(dt,'create_account_identity',return_value=IDENTITY))

    def pipe(self,*answers):
        raw=b''.join((json.dumps(x)+'\n').encode() for x in answers)
        self.enterContext(patch.object(dt.sys,'stdin',Row(buffer=io.BytesIO(raw))))

    async def test_2fa_select_team_and_reuse_key(self):
        self.pipe(['example@test.invalid','dummy-pass'],['123456'],['0'])
        def login(email,password,callback):
            self.assertEqual(callback(),'123456')
            return self.session
        self.api.authenticate.side_effect=login
        await dt.run_action(self.args)
        self.store.save_session.assert_called_once_with(TEAM,self.session)
        self.generate.assert_not_called()
        self.emit.assert_called_with('teams',teams=[TEAM_ROW])
        for secret in ('dummy-pass','123456','example@test.invalid'):
            self.assertNotIn(secret,str(self.emit.call_args_list))

    async def test_cancel_login_or_team_never_persists(self):
        self.pipe(None,['user','pw'],None)
        for _ in range(2):
            await dt.run_action(self.args)
            self.emit.assert_called_with('account-canceled')
        self.store.save_session.assert_not_called()
        self.generate.assert_not_called()

    async def test_cancel_code_does_not_authenticate(self):
        self.pipe(['user','pw'],None)
        self.api.authenticate.side_effect=lambda a,b,code:code()
        await dt.run_action(self.args)
        self.emit.assert_called_with('account-canceled')
        self.store.save_session.assert_not_called()

    async def test_invalid_team_index_is_rejected(self):
        self.pipe(['user','pw'],['-1'])
        await dt.run_action(self.args)
        self.store.save_session.assert_not_called()

    async def test_multiple_keys_exact_choice(self):
        chosen=dict(TEAM_ROW,identity='B'*40)
        self.teams.return_value=[TEAM_ROW,chosen]
        self.pipe(['user','pw'],['0'],['1'])
        await dt.run_action(self.args)
        self.emit.assert_called_with('teams',teams=[chosen])

    async def test_create_only_after_consent_and_matching_readback(self):
        self.pipe(['user','pw'],['0'],None,['user','pw'],['0'],['0'])
        self.teams.side_effect=[[],[],[TEAM_ROW]]
        await dt.run_action(self.args)
        self.generate.assert_not_called()
        self.store.save_session.assert_not_called()
        await dt.run_action(self.args)
        self.generate.assert_called_once_with(self.api,self.team,self.store)
        self.store.save_session.assert_called_once_with(TEAM,self.session)
        self.api.revoke_certificate.assert_not_called()

    async def test_wrong_certificate_never_selected(self):
        self.pipe(['user','pw'],['0'],['0'])
        self.teams.side_effect=[[],[dict(TEAM_ROW,identity='A'*40)]]
        with self.assertRaises(dt.AccountOperationFailed):await dt.run_action(self.args)
        self.store.save_session.assert_not_called()

    async def test_provider_errors_never_echo_secrets(self):
        self.pipe(['user','pw'])
        self.api.authenticate.side_effect=RuntimeError('secret-test')
        with self.assertRaises(dt.AccountOperationFailed) as caught:await dt.run_action(self.args)
        self.assertNotIn('secret-test',str(caught.exception))
        self.assertNotIn('secret-test',dt.describe_error(Exception('secret-test'),'account-login'))
        self.store.save_session.assert_not_called()

    async def test_session_must_round_trip_before_success(self):
        self.pipe(['user','pw'],['0'])
        self.store.load_session.return_value=Row(dsid='test',gs_token='old',token_expiry=self.session.token_expiry)
        with self.assertRaisesRegex(dt.AccountOperationFailed,'did not confirm'):
            await dt.run_action(self.args)
        self.assertNotIn('teams',[call.args[0] for call in self.emit.call_args_list])

    async def test_logout_only_deletes_selected_session(self):
        await dt.run_action(Row(action='account-logout',team=TEAM))
        self.store.delete_session.assert_called_once_with(TEAM)
        self.store.delete_identity.assert_not_called()
        self.api.revoke_certificate.assert_not_called()

    def test_unavailable_session_or_wrong_team_blocks_profile(self):
        self.session.token_expiry=datetime.now(timezone.utc)-timedelta(seconds=1)
        for session in (None,self.session):
            self.store.load_session.return_value=session
            with self.assertRaises(dt.AccountSessionRequired):dt.direct_profile_data(TARGET,TEAM,SERIAL,False)
        self.store.load_session.return_value=Row(token_expiry=datetime.now(timezone.utc)+timedelta(days=1))
        self.api.fetch_teams.return_value=[Row(identifier='OTHERTEAM1')]
        with self.assertRaises(dt.AccountSessionRequired):dt.direct_profile_data(TARGET,TEAM,SERIAL,False)
        self.api.fetch_devices.assert_not_called()
        self.api.add_app_id.assert_not_called()

    def test_renewal_cannot_register_new_id_or_device(self):
        self.api.fetch_devices.return_value=[]
        with self.assertRaises(dt.AccountOperationFailed):dt.direct_profile_data(TARGET,TEAM,SERIAL,True)
        self.api.fetch_app_ids.return_value=[]
        with self.assertRaises(dt.AccountOperationFailed):dt.direct_profile_data(TARGET,TEAM,SERIAL,True)
        self.api.register_device.assert_not_called()
        self.api.add_app_id.assert_not_called()

    def test_new_install_checks_registration_and_profile_team(self):
        self.api.fetch_app_ids.return_value=[]
        self.api.fetch_devices.return_value=[]
        self.api.register_device.return_value=Row(identifier=SERIAL)
        self.api.add_app_id.return_value=Row(bundle_identifier=TARGET)
        self.assertEqual(dt.direct_profile_data(TARGET,TEAM,SERIAL,False),b'profile')
        self.api.register_device.assert_called_once_with('Unimirror iPhone',SERIAL,self.team)
        self.api.add_app_id.assert_called_once()
        self.api.fetch_provisioning_profile.return_value.team_identifier='OTHERTEAM1'
        with self.assertRaises(dt.AccountOperationFailed):dt.direct_profile_data(TARGET,TEAM,SERIAL,False)

    async def test_direct_path_no_xcode_even_on_rejection(self):
        self.enterContext(patch.object(dt,'matching_cached_profile',AsyncMock(return_value=None)))
        self.enterContext(patch.object(dt,'make_provision_project',side_effect=AssertionError('Xcode invoked')))
        tool=self.enterContext(patch.object(dt,'apple_tool',AsyncMock(return_value=plistlib.dumps(dev_profile()))))
        token=dt.DIRECT_ACCOUNT.set(True)
        try:
            with tempfile.TemporaryDirectory() as root:
                result=await dt.get_quick_profile(Path(root),TARGET,TEAM,SERIAL,preferred=IDENTITY)
                self.assertEqual(result.read_bytes(),b'profile')
                self.assertEqual(tool.await_args.args[0],dt.SECURITY)
                self.api.fetch_provisioning_profile.side_effect=RuntimeError('private server detail')
                with self.assertRaises(dt.AccountOperationFailed) as exc:
                    await dt.get_quick_profile(Path(root),TARGET,TEAM,SERIAL,preferred=IDENTITY)
                self.assertNotIn('private server detail',str(exc.exception))
        finally:dt.DIRECT_ACCOUNT.reset(token)

    async def test_direct_profile_rejects_mismatched_key_and_unchanged_expiry(self):
        with tempfile.TemporaryDirectory() as root,patch.object(dt,'apple_tool',AsyncMock(return_value=plistlib.dumps(dev_profile()))):
            with self.assertRaises(dt.AccountOperationFailed):
                await dt.direct_profile(root,TARGET,TEAM,SERIAL,'A'*40,None,None)
            with self.assertRaises(dt.ProfileNotExtended):
                await dt.direct_profile(root,TARGET,TEAM,SERIAL,IDENTITY,datetime.now().timestamp()+864000,None)
