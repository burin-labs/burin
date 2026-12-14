import unittest
from boltons.setutils import IndexedSet
class Regression(unittest.TestCase):
 def test_tail_churn(self):
  s=IndexedSet(range(39))
  for v in (0,37,36,38): s.remove(v)
  s.add(39); self.assertEqual(s.index(39),35); self.assertEqual(s[-1],39)

unittest.main()
