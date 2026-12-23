"""Automatic sign-in provider selection, consent and private IPC (offline)."""
import unittest
from types import SimpleNamespace as Row
from unittest.mock import Mock, patch

import device_tools as dt
import test_apple_accounts as accounts
from test_remote_anisette import STATE
from test_quick_install import TEAM, TEAM_ROW


def provider_mock():
    p=Mock()
    p.remote=Mock()
    p.apple=Mock()
    return p


class ProviderSelectionTests(unittest.TestCase):
    def setUp(self):
        self.emit=self.enterContext(patch.object(dt,'emit'))
        self.local=self.enterContext(patch.object(dt,'local_login_preflight'))
        self.remote=self.enterContext(patch.object(dt,'RemoteAnisetteV3'))

    def test_default_local_never_contacts_remote(self):
        p=dt.RemoteAccountSession(Row(),STATE)
        self.assertEqual(dt.choose_login_provider('auto-local',p),('local',None))
        self.local.assert_called_once_with()
        self.remote.assert_not_called()

    def test_saved_provider_first_and_same_state(self):
        saved=dt.RemoteAccountSession(Row(),dict(STATE,provider='remote-sidestore'))
        provider=provider_mock()
        self.remote.return_value=provider
        mode,actual=dt.choose_login_provider('auto-remote',saved)
        self.assertEqual(mode,'remote-sidestore')
        self.assertIs(actual,provider)
        self.remote.assert_called_once_with('remote-sidestore',saved.remote_state)
        provider._load_info.assert_called_once_with()
        provider.prepare.assert_called_once_with()
        self.local.assert_not_called()

    def test_local_prior_success_first_with_remote_permission(self):
        self.assertEqual(dt.choose_login_provider('auto-remote',Row()),('local',None))
        self.local.assert_called_once_with()
        self.remote.assert_not_called()

    def test_auto_skips_only_unready_metadata_provider(self):
        first,second=provider_mock(),provider_mock()
        first._load_info.side_effect=dt.RemoteAnisetteError('HTTP 503')
        self.remote.side_effect=[first,second]
        mode,p=dt.choose_login_provider('auto-remote',None)
        self.assertEqual(mode,'remote-sidestore')
        self.assertIs(p,second)
        first.prepare.assert_not_called()
        first.remote.close.assert_called_once_with()
        first.apple.close.assert_called_once_with()
        second.prepare.assert_called_once_with()
        self.local.assert_not_called()

    def test_no_switch_after_selected_provisioning_begins(self):
        provider=provider_mock()
        provider.prepare.side_effect=dt.RemoteAnisetteError('Apple provisioning declined')
        self.remote.return_value=provider
        with self.assertRaisesRegex(dt.AccountOperationFailed,'iLoader Anisette'):
            dt.choose_login_provider('auto-remote',None)
        self.remote.assert_called_once_with('remote-iloader',None)
        self.local.assert_not_called()

    def test_unavailable_local_only_no_fallback(self):
        self.local.side_effect=RuntimeError('secret response')
        with self.assertRaises(dt.AccountOperationFailed) as caught:
            dt.choose_login_provider('auto-local',None)
        self.assertNotIn('secret response',str(caught.exception))
        self.remote.assert_not_called()

    def test_manual_choice_does_not_check_other_providers(self):
        provider=provider_mock()
        self.remote.return_value=provider
        mode,p=dt.choose_login_provider('remote-sidestore',None)
        self.assertEqual(mode,'remote-sidestore')
        self.assertIs(p,provider)
        self.remote.assert_called_once_with('remote-sidestore',None)
        provider._load_info.assert_not_called()
        provider.prepare.assert_called_once_with()
        self.local.assert_not_called()

    def test_saved_session_requires_matching_email_and_valid_team(self):
        store=Mock()
        a=dt.RemoteAccountSession(Row(account=Row(email='other@example.invalid')),STATE)
        b=Row(account=Row(email='user@example.invalid'))
        store.load_session.side_effect=[a,b]
        self.assertIs(dt.matching_account_session(store,' USER@example.invalid ',['bad',TEAM,TEAM,'OTHERTEAM1']),b)
        self.assertEqual([call.args[0] for call in store.load_session.call_args_list],[TEAM,'OTHERTEAM1'])
        store.load_session.reset_mock(side_effect=True)
        store.load_session.return_value=a
        self.assertIsNone(dt.matching_account_session(store,'user@example.invalid',[TEAM]))


class AutomaticLoginActionTests(unittest.IsolatedAsyncioTestCase):
    setUp=accounts.AccountTests.setUp
    pipe=accounts.AccountTests.pipe

    async def test_single_form_otp_single_team_and_remote_persistence(self):
        self.pipe(['user@example.invalid','dummy-password','auto-remote'],['123456'])
        provider=provider_mock()
        provider.export_state.return_value=STATE
        self.store.load_session.return_value=dt.RemoteAccountSession(self.session,STATE)
        def sign_in(email,password,callback):
            self.assertEqual(email,'user@example.invalid')
            self.assertEqual(password,'dummy-password')
            self.assertEqual(callback(),'123456')
            return self.session
        self.api.authenticate.side_effect=sign_in
        with patch.object(dt,'choose_login_provider',return_value=('remote-iloader',provider)) as choose:
            await dt.account_action(Row(action='account-login',auth_provider='auto',account_team=[]))
        choose.assert_called_once_with('auto-remote',None)
        self.api.authenticate.assert_called_once()
        self.store.save_remote_session.assert_called_once_with(TEAM,self.session,STATE)
        self.generate.assert_not_called()
        prompts=[call.kwargs['code'] for call in self.emit.call_args_list if call.args[0]=='account-prompt']
        self.assertEqual(prompts,['signin','verification'])
        for token in ('dummy-password','123456','user@example.invalid'):
            self.assertNotIn(token,str(self.emit.call_args_list))

    async def test_apple_rejection_never_retries_another_provider(self):
        self.pipe(['user@example.invalid','dummy-password','auto-remote'])
        provider=provider_mock()
        self.api.authenticate.side_effect=dt.AccountOperationFailed('Apple authentication returned HTTP 503.')
        with patch.object(dt,'choose_login_provider',return_value=('remote-iloader',provider)) as choose:
            with self.assertRaises(dt.AccountOperationFailed) as caught:
                await dt.account_action(Row(action='account-login',auth_provider='auto'))
        self.assertIn('iLoader Anisette v3',str(caught.exception))
        self.assertIn('No alternate provider was tried',str(caught.exception))
        choose.assert_called_once_with('auto-remote',None)
        self.api.authenticate.assert_called_once()
        self.store.save_session.assert_not_called()
        self.store.save_remote_session.assert_not_called()

    async def test_cancel_does_not_probe_any_provider(self):
        self.pipe(None)
        with patch.object(dt,'choose_login_provider') as choose:
            await dt.account_action(Row(action='account-login',auth_provider='auto'))
        choose.assert_not_called()
        self.api.authenticate.assert_not_called()
        self.emit.assert_called_with('account-canceled')

    async def test_multiple_teams_still_require_explicit_selection(self):
        self.pipe(['user@example.invalid','dummy-password','auto-local'],['0'])
        self.api.fetch_teams.return_value=[self.team,Row(identifier='OTHERTEAM1',name='Another',is_free=True)]
        with patch.object(dt,'choose_login_provider',return_value=('local',None)):
            await dt.account_action(Row(action='account-login',auth_provider='auto'))
        prompts=[call.kwargs['code'] for call in self.emit.call_args_list if call.args[0]=='account-prompt']
        self.assertEqual(prompts,['signin','team'])
        self.store.save_session.assert_called_once_with(TEAM,self.session)
        self.emit.assert_called_with('teams',teams=[TEAM_ROW])
