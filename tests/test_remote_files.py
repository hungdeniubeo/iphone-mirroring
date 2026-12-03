import pathlib
import tempfile
import unittest
from unittest.mock import AsyncMock, patch
import device_tools as dt

class RemotePathTests(unittest.TestCase):
    def test_scopes(self):
        self.assertEqual(dt.safe_remote_path('photos','/DCIM/100APPLE/IMG.jpg'),'/DCIM/100APPLE/IMG.jpg')
        self.assertEqual(dt.safe_remote_path('documents','/Documents/tài liệu.pdf'),'/Documents/tài liệu.pdf')
        for scope,path in [('photos','/DCIM/../private'),('photos','/DCIM2'),('documents','/Library'),('documents','/Documents//a'),('documents','/Documents/a\\b'),('documents','/Documents/a\x00b')]:
            with self.subTest(path=path),self.assertRaises(dt.DeviceError):dt.safe_remote_path(scope,path)

class RemoteFileTests(unittest.IsolatedAsyncioTestCase):
    async def test_symlink_never_followed(self):
        service=AsyncMock()
        service.stat.side_effect=[{'st_ifmt':'S_IFDIR'},{'st_ifmt':'S_IFLNK'}]
        with self.assertRaises(dt.DeviceError):await dt.remote_stat_tree(service,'documents','/Documents/link/secret')
        self.assertEqual(service.stat.await_count,2)

    async def test_download_and_no_overwrite(self):
        service=AsyncMock()
        service.stat.side_effect=[{'st_ifmt':'S_IFDIR'},{'st_ifmt':'S_IFREG','st_size':4},{'st_ifmt':'S_IFREG','st_size':4},{'st_ifmt':'S_IFDIR'},{'st_ifmt':'S_IFREG','st_size':4}]
        service.fopen.return_value=1;service.fread.side_effect=[b'abcd',b'']
        with tempfile.TemporaryDirectory() as folder,patch.object(dt,'emit'):
            output=pathlib.Path(folder)/'new'
            await dt.download_remote(service,'documents','/Documents/file',output)
            self.assertEqual(output.read_bytes(),b'abcd')
            with self.assertRaisesRegex(dt.DeviceError,'never overwritten'):await dt.download_remote(service,'documents','/Documents/file',output)
            self.assertEqual(output.read_bytes(),b'abcd')

    async def test_photo_upload_refused(self):
        service=AsyncMock()
        with self.assertRaisesRegex(dt.DeviceError,'read-only'):await dt.upload_remote(service,'photos','/DCIM','source')
        service.stat.assert_not_awaited()
