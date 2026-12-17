struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn f(p: D, q: D) -> D { let a = D { id: 3 }; return q; }
fn main() { let r = f(D { id: 1 }, D { id: 2 }); println!("{}", 0); }
