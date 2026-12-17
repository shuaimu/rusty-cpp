struct S { a: i32 }
impl Drop for S { fn drop(&mut self) { println!("{}", 1000 + self.a); } }
fn main() { let mut s = S { a: 1 }; s.a += { s = S { a: 100 }; 5 }; println!("{}", s.a); }
