struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn consume(b: Box<D>) { println!("{}", 100); }
fn main() { let mut b = Box::new(D { id: 1 }); *b = { consume(b); b = Box::new(D { id: 2 }); D { id: 3 } }; println!("{}", b.id); }
