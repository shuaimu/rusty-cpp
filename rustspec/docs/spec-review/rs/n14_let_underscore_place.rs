struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn main() { let x = D { id: 1 }; let y = D { id: 2 }; let _ = x; println!("{}", 0); }
