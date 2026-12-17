struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn main() { let b = Box::new(D { id: 1 }); *b; println!("{}", 0); }
