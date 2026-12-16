struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
struct S { a: i32, d: D }
fn main() { let mut s = S { a: 1, d: D { id: 1 } }; s.a = { let t = s; s = S { a: 2, d: D { id: 2 } }; 7 }; println!("{}", s.a); }
