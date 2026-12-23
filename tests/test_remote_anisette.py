"""Offline v3 protocol, strict network boundaries and Keychain contracts."""
import base64
from datetime import datetime, timedelta, timezone
import json
import plistlib
from types import SimpleNamespace as Row
import unittest
from unittest.mock import Mock, patch

import device_tools as dt
from test_quick_install import TEAM, TEAM_ROW
import test_apple_accounts as accounts

STATE={
    'provider':'remote-iloader',
    'identifier':base64.b64encode(b'0'*16).decode(),
    'adi_pb':base64.b64encode(b'fake-provisioning-blob').decode(),
}
INFO={'client_info':'provider-described client','user_agent':'provider-described agent'}
HEADERS={'result':'Headers','X-Apple-I-MD':'dummy-otp','X-Apple-I-MD-M':'dummy-mid','X-Apple-I-MD-RINFO':'84215040'}
URLS={'urls':{'midStartProvisioning':'https://gsa.apple.com/start','midFinishProvisioning':'https://gsa.apple.com/finish'}}


class Response:
    def __init__(self,value,status=200,plist=False):
        self.status_code=status
        self.content=plistlib.dumps(value) if plist else json.dumps(value).encode()
    def __enter__(self):return self
    def __exit__(self,*args):pass
    def iter_content(self,chunk_size):
        yield self.content


class Socket:
    def __init__(self):
        self.messages=iter([
            {'result':'GiveIdentifier'},
            {'result':'GiveStartProvisioningData'},
            {'result':'GiveEndProvisioningData','cpim':'test-cpim'},
            {'result':'ProvisioningSuccess','adi_pb':STATE['adi_pb']},
        ])
        self.sent=[]
    def __enter__(self):return self
    def __exit__(self,*args):pass
    def recv(self,timeout):return json.dumps(next(self.messages))
    def send(self,value):self.sent.append(json.loads(value))


class RemoteProtocolTests(unittest.TestCase):
    def make(self,state=None):
        self.remote=Mock()
        self.apple=Mock()
        self.ws=Socket()
        self.connect=Mock(return_value=self.ws)
        factory=Mock(side_effect=[self.remote,self.apple])
        return dt.RemoteAnisetteV3('remote-iloader',state,http_factory=factory,ws_connect=self.connect)

    def test_fresh_provision_only_sends_expected_metadata(self):
        provider=self.make()
        self.remote.request.side_effect=[Response(INFO),Response(HEADERS)]
        self.apple.request.side_effect=[Response(URLS,plist=True),
            Response({'Response':{'spim':'test-spim'}},plist=True),
            Response({'Response':{'ptm':'test-ptm','tk':'test-tk'}},plist=True)]
        with patch.dict(dt.sys.modules,{'sideload.models':Row(AnisetteData=Row)}):
            data=provider.get_anisette()
        self.assertEqual(data.device_description,INFO['client_info'])
        self.assertEqual(data.one_time_password,'dummy-otp')
        self.assertEqual(data.device_serial,'')
        self.assertEqual(provider.export_state()['adi_pb'],STATE['adi_pb'])
        self.assertEqual(self.ws.sent,[{'identifier':provider.identifier},{'spim':'test-spim'},{'ptm':'test-ptm','tk':'test-tk'}])
        self.connect.assert_called_once_with('wss://ani.iloader.app/v3/provisioning_session')
        self.assertEqual(self.remote.request.call_count,2)
        self.assertEqual(self.apple.request.call_count,3)
        for client in (self.remote,self.apple):
            self.assertTrue(client.verify)
            self.assertFalse(client.trust_env)
            for call in client.request.call_args_list:self.assertFalse(call.kwargs['allow_redirects'])
        body=json.loads(self.remote.request.call_args.kwargs['data'])
        self.assertEqual(set(body),{'identifier','adi_pb'})
        self.assertEqual(plistlib.loads(self.apple.request.call_args.kwargs['data'])['Request'],{'cpim':'test-cpim'})

    def test_saved_provider_never_reprovisions_or_switches(self):
        provider=self.make(STATE)
        self.remote.request.side_effect=[Response(INFO),Response({'result':'GetHeadersError','message':'do not leak'})]
        with self.assertRaises(dt.RemoteAnisetteError) as exc:provider.get_anisette()
        self.assertNotIn('do not leak',str(exc.exception))
        self.apple.request.assert_not_called()
        self.connect.assert_not_called()
        self.assertEqual(self.remote.request.call_count,2)

    def test_rejects_untrusted_apple_url_before_websocket(self):
        provider=self.make()
        self.remote.request.return_value=Response(INFO)
        self.apple.request.return_value=Response({'urls':{'midStartProvisioning':'https://evil.invalid/start',
             'midFinishProvisioning':'https://gsa.apple.com/finish'}},plist=True)
        with self.assertRaisesRegex(dt.RemoteAnisetteError,'authorized HTTPS'):provider.prepare()
        self.connect.assert_not_called()
        self.assertEqual(self.apple.request.call_count,1)

    def test_redirect_is_not_followed(self):
        provider=self.make(STATE)
        self.remote.request.return_value=Response({},status=302)
        with self.assertRaisesRegex(dt.RemoteAnisetteError,'HTTP 302'):provider.prepare()
        self.remote.request.assert_called_once()
        self.assertFalse(self.remote.request.call_args.kwargs['allow_redirects'])

    def test_invalid_metadata_rejected(self):
        provider=self.make(STATE)
        self.remote.request.return_value=Response(dict(INFO,user_agent='ok\r\nX-Injected: unsafe'))
        with self.assertRaises(dt.RemoteAnisetteError):provider.prepare()
        self.connect.assert_not_called()

    def test_malformed_or_other_provider_state_rejected(self):
        for state in (dict(STATE,identifier='bad'),dict(STATE,provider='other'),dict(STATE,adi_pb='!'),
                      dict(STATE,provider='remote-sidestore')):
            with self.assertRaises(dt.RemoteAnisetteError):self.make(state)

    def test_remote_session_reconstructs_provider_for_developer_calls(self):
        session=Row(dsid='dsid',gs_token='token')
        wrapped=dt.RemoteAccountSession(session,STATE)
        remote=Mock()
        # Only intercept the constructor with a class, preserving isinstance checks.
        class FakeProvider:
            def __init__(self,mode,state):
                remote(mode,state)
        class FakeDeveloper:
            def __init__(self,session,provider):self.provider=provider
        with patch.object(dt,'RemoteAnisetteV3',FakeProvider),patch.dict(dt.sys.modules,{
             'sideload.apple.anisette':Row(AnisetteProvider=Mock()),
             'sideload.apple.auth':Row(GrandSlamClient=Mock()),
             'sideload.apple.developer':Row(DeveloperServiceClient=FakeDeveloper)}):
            client=dt.account_client(wrapped)
        remote.assert_called_once_with('remote-iloader',STATE)
        self.assertIsInstance(client.provider,FakeProvider)

    def test_keychain_atomic_remote_payload_and_legacy_read(self):
        class FakeStore:
            @staticmethod
            def _session_from_blob(team,data):
                return Row(dsid=data['dsid'],gs_token=data['gs_token'])
            def _run_interactive(self,args):
                calls.append(args)
                return Row(returncode=0)
        calls=[]
        module=Row(KeychainStore=FakeStore)
        session=Row(dsid='dsid',gs_token='session-token',token_expiry=datetime.now(timezone.utc)+timedelta(days=1),
                    account=Row(first_name='A',last_name='B',email='example@test.invalid',dsid='dsid'))
        with patch.dict(dt.sys.modules,{'sideload':Row(keychain=module)}):
            store=dt.account_store()
            store.save_remote_session(TEAM,session,STATE)
            self.assertEqual(len(calls),1)
            blob=calls[0][calls[0].index('-w')+1]
            payload=json.loads(base64.b64decode(blob.removeprefix('b64:')))
            saved=store._session_from_blob(TEAM,payload)
            self.assertEqual(saved.remote_state,STATE)
            self.assertEqual(saved.gs_token,'session-token')
            self.assertEqual(store._session_from_blob(TEAM,{'dsid':'dsid','gs_token':'legacy'}).gs_token,'legacy')
        self.assertEqual(calls[0][calls[0].index('-a')+1],TEAM)
        self.assertEqual(calls[0][-1],'-U')


class RemoteAccountActionTests(unittest.IsolatedAsyncioTestCase):
    setUp=accounts.AccountTests.setUp
    pipe=accounts.AccountTests.pipe
    async def test_remote_sign_in_reuses_one_provider_and_persists_remote_state(self):
        self.pipe(['test@test.invalid','dummy-password'],['0'])
        provider=Mock()
        provider.export_state.return_value=STATE
        self.store.load_session.return_value=dt.RemoteAccountSession(self.session,STATE)
        with patch.object(dt,'RemoteAnisetteV3',return_value=provider) as constructor:
            await dt.account_action(Row(action='account-login',auth_provider='remote-iloader'))
        constructor.assert_called_once_with('remote-iloader')
        provider.prepare.assert_called_once_with()
        self.store.save_remote_session.assert_called_once_with(TEAM,self.session,STATE)
        self.store.save_session.assert_not_called()
        self.generate.assert_not_called()
        self.emit.assert_called_with('teams',teams=[TEAM_ROW])

    async def test_remote_failure_before_credentials_does_not_fallback(self):
        provider=Mock()
        provider.prepare.side_effect=dt.RemoteAnisetteError('Remote Anisette returned HTTP 503.')
        with patch.object(dt,'RemoteAnisetteV3',return_value=provider),patch.object(dt,'account_prompt') as prompt:
            with self.assertRaises(dt.RemoteAnisetteError):
                await dt.account_action(Row(action='account-login',auth_provider='remote-iloader'))
        prompt.assert_not_called()
        self.api.authenticate.assert_not_called()
        self.store.save_session.assert_not_called()
        self.store.save_remote_session.assert_not_called()
        self.generate.assert_not_called()
