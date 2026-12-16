struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn mk(i: i32) -> D { D { id: i } }
fn main() {
  { let a = D { id: 1 }; D { id: 2 } };
  println!("{}", 0);
  let y = { let a = D { id: 3 }; D { id: 4 } };
  println!("{}", 5);
  mk(6);
  println!("{}", 7);
  if true { D { id: 8 } } else { D { id: 9 } };
  println!("{}", 10);
}
