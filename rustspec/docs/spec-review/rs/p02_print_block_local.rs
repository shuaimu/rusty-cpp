struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
fn main() { println!("{}", { let d = D { id: 1 }; 5 }); }
