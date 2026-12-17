struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn f() -> i32 { let a = D { id: 1 }; while (if a.id > 0 { return 5 } else { true }) {} 0 }
fn main() { println!("{}", f()); }
