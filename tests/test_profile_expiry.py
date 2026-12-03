import unittest
from datetime import datetime, timezone
from device_tools import annotate_profile_expiry

class ProfileExpiryTests(unittest.TestCase):
    def test_exact_unique_and_ambiguous(self):
        rows = [{'bundleID': 'test.demo'}]
        raw = {'test.demo': {'ApplicationIdentifier': 'TEAM.test.demo'}}
        date = datetime(2030, 1, 1, tzinfo=timezone.utc)
        profile = {'Entitlements': {'application-identifier': 'TEAM.test.demo'}, 'ExpirationDate': date}
        self.assertEqual(annotate_profile_expiry(rows, raw, [profile])[0]['profileExpiry'], date.timestamp())
        other = dict(profile, ExpirationDate=datetime(2031, 1, 1, tzinfo=timezone.utc))
        self.assertNotIn('profileExpiry', annotate_profile_expiry([{'bundleID':'test.demo'}], raw, [profile, other])[0])
        self.assertNotIn('profileExpiry', annotate_profile_expiry([{'bundleID':'test.demo'}], {}, [profile])[0])

if __name__ == '__main__':
    unittest.main()
