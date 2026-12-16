struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn drop(d: D) { println!("{}", 100); }
fn main() { let d = D { id: 1 }; drop(d); println!("{}", 0); }
