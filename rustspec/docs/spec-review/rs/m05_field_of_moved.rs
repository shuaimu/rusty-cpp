struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
struct S { a: i32 }
fn consume(s: S) {}
fn main() { let mut s = S { a: 1 }; consume(s); s.a = 2; }
