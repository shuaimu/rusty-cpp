struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn f(p: D) -> i32 { let a = D { id: 3 }; for i in 0..10 { let b = D { id: 10 + i }; if i == 2 { return i; } } 0 }
fn main() { println!("{}", f(D { id: 1 })); }
