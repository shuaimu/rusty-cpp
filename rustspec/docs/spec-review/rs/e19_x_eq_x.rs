struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn main() { let mut x = D { id: 1 }; x = x; println!("{}", 0); }
