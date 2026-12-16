struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn f(a: D, b: D, c: D) { let x = D { id: 4 }; println!("{}", 0); }
fn main() { f(D { id: 1 }, D { id: 2 }, D { id: 3 }); println!("{}", 9); }
