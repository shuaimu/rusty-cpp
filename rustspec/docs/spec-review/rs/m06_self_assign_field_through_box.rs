struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
struct S { b: Box<D>, n: i32 }
impl Drop for S { fn drop(&mut self) { *self.b = D { id: 9 }; self.n = 3; println!("{}", self.n); } }
fn main() { let s = S { b: Box::new(D { id: 1 }), n: 0 }; }
