import unittest
from boltons.ioutils import SpooledStringIO
class Regression(unittest.TestCase):
 def test_length_preserves_position(self):
  with SpooledStringIO() as f:
   f.write('a☃bcd'); f.seek(1)
   self.assertEqual(f.len,5); self.assertEqual(f.tell(),1)

unittest.main()
