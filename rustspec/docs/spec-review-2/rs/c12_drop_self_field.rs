struct S { a: i32 }
impl Drop for S { fn drop(&mut self) { self.a += 1; println!("{}", self.a); } }
fn main() { let s = S { a: 1 }; }
