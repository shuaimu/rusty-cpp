struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn main() { let d = D { id: 1 }; let x: u8 = 255; println!("{}", 0); println!("{}", x + 1); }
