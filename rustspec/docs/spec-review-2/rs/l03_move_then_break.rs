struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn take(d: D) {}
fn main() { let x = D { id: 1 }; loop { take(x); break; } println!("{}", 0); }
