import unittest
from boltons.urlutils import URL
class Regression(unittest.TestCase):
 def test_zero_port(self):
  self.assertEqual(URL('http://example.com:0/path').to_text(),'http://example.com:0/path')

unittest.main()
