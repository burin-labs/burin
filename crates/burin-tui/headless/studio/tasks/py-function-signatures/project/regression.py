import unittest
from boltons.funcutils import FunctionBuilder
class Regression(unittest.TestCase):
 def test_empty_globals(self):
  scope={}; f=FunctionBuilder('f',body='return x').get_func(execdict=scope)
  scope['x']=7; self.assertEqual(f(),7)

unittest.main()
