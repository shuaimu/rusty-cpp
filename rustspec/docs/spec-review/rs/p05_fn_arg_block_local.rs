struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn f(x: i32) -> i32 { println!("{}", 10); x }
fn main() { let r = f({ let d = D { id: 1 }; 5 }); println!("{}", r); }
