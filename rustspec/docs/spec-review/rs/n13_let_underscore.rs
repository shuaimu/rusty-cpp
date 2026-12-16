struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn main() { let _ = D { id: 1 }; println!("{}", 0); }
