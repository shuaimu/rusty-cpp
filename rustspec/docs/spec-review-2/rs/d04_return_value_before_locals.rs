struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn f(p: D) -> D { let a = D { id: 3 }; loop { let b = D { id: 4 }; return D { id: 5 }; } }
fn main() { let r = f(D { id: 1 }); println!("{}", 0); }
