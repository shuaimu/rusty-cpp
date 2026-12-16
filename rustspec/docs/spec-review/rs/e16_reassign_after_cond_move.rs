struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn consume(d: D) { println!("{}", 100); }
fn t(c: bool) { let mut x = D { id: 1 }; if c { consume(x); } x = D { id: 2 }; println!("{}", 0); }
fn main() { t(true); println!("{}", 55); t(false); }
