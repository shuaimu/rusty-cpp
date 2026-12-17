struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn take(d: D) {}
fn main() { let mut x = D { id: 1 }; take(x); loop { x = D { id: 2 }; break; } let y = x; println!("{}", 0); }
