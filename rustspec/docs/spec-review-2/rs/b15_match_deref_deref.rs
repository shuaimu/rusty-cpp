struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D), W }
fn main() { let b = Box::new(Box::new(E::V(D { id: 1 }))); match **b { E::V(d) => println!("{}", 0), E::W => {} } println!("{}", 9); }
