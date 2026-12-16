struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn consume(d: D) -> bool { println!("{}", 100); true }
fn t(c: bool) { let x = D { id: 1 }; let r = c && consume(x); println!("{}", r); }
fn main() { t(true); t(false); }
