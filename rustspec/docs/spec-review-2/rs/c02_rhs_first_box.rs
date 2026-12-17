struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn main() { let mut b = Box::new(1); *b += { b = Box::new(10); 5 }; println!("{}", *b); }
