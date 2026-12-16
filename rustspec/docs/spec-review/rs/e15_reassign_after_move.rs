struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn consume(d: D) { println!("{}", 100); }
fn main() { let mut x = D { id: 1 }; consume(x); x = D { id: 2 }; println!("{}", 0); }
