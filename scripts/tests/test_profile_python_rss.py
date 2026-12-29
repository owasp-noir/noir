import unittest

from scripts.profile_python_rss import components


class MappingSizes(unittest.TestCase):
    def test_anonymous_pages_in_executable_mapping_are_counted_once(self):
        sample = """4000-5000 r-xp 00000000 08:01 45 /dir with spaces/noir
Rss: 16 kB
Anonymous: 4 kB
5000-6000 r--p 00001000 08:01 45 /dir with spaces/noir
Rss: 8 kB
Anonymous: 0 kB
6000-7000 r-xp 00000000 08:01 46 /lib/test.so
Rss: 12 kB
Anonymous: 0 kB
7000-8000 rw-p 00000000 00:00 0
Rss: 8 kB
Anonymous: 8 kB
"""
        self.assertEqual(components(sample, "/dir with spaces/noir"),
                         dict(total=44, anonymous=12, code=12, data=8, other=12))
