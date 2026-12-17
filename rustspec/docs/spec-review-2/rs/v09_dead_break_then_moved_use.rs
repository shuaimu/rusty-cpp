struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn f(n: i32) -> i32 { let a = D { id: 1 }; let b = a; loop { if n > 0 { return 7; } continue; break; } let c = a; 0 }
fn main() { println!("{}", f(1)); }
