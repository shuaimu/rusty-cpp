struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
struct S { a: i32, d: D }
fn main() {
  let mut s = S { a: 0, d: D { id: 1 } };
  s.a = { s = S { a: 10, d: D { id: 2 } }; 100 };
  println!("{}", s.a);
  println!("{}", s.d.id);
}
