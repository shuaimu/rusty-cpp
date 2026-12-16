struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn main() { let mut b = Box::new(D { id: 1 }); *b = { b = Box::new(D { id: 2 }); D { id: 3 } }; println!("{}", b.id); }
