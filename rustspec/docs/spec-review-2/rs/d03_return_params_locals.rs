struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn f(p: D, q: D) -> i32 { let a = D { id: 3 }; { let b = D { id: 4 }; if p.id > 0 { return 9; } } 0 }
fn main() { println!("{}", f(D { id: 1 }, D { id: 2 })); }
