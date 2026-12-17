struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn take(d: D) {}
fn main() { let x = D { id: 1 }; let mut i = 0; loop { i += 1; if i > 2 { break; } continue; take(x); take(x); } println!("{}", 0); }
