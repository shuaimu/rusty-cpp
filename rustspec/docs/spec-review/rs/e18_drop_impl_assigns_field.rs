struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
struct S { d: D, e: D }
impl Drop for S { fn drop(&mut self) { self.d = D { id: 9 }; println!("{}", 50); } }
fn main() { let s = S { d: D { id: 1 }, e: D { id: 2 } }; }
