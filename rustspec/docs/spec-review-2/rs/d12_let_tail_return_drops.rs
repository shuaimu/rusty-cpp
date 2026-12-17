struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn f() -> i32 { let a = D { id: 1 }; let y: i32 = { let z = D { id: 2 }; return 5; }; y }
fn main() { println!("{}", f()); }
