import unittest
from boltons.iterutils import remap
from collections import namedtuple
class Regression(unittest.TestCase):
 def test_namedtuple_mapping(self):
  P=namedtuple('P','x y'); self.assertEqual(remap({'p':P(1,2)}),{'p':P(1,2)})

unittest.main()
