struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn consume(d: D) { println!("{}", 100); }
fn t(c: bool) { let x = D { id: 1 }; if c { consume(x); } println!("{}", 0); }
fn main() { t(true); t(false); }
