struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn take(d: D) {}
fn main() { let mut x = D { id: 1 }; let mut i = 0; while i < 3 { i += 1; if i == 2 { take(x); } x = D { id: 10 + i }; } println!("{}", 0); }
