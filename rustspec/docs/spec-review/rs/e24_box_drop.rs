struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
struct S { d: D, b: Box<D> }
fn main() { let s = Box::new(S { b: Box::new(D { id: 2 }), d: D { id: 1 } }); let bb = Box::new(Box::new(D { id: 3 })); println!("{}", s.b.id); }
