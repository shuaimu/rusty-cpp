struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn take(d: D) {}
fn main() { let mut x = D { id: 1 }; let mut i = 0; while i < 2 { i += 1; take(x); if i == 1 { x = D { id: 2 }; } else { x = D { id: 3 }; } } println!("{}", 0); }
