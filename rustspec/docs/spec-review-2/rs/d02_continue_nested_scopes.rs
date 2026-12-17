struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn main() { let mut i = 0; let a = D { id: 1 }; while i < 2 { i += 1; let b = D { id: 10 + i }; { let c = D { id: 20 + i }; if i == 1 { continue; } } println!("{}", 100 + i); } println!("{}", 0); }
