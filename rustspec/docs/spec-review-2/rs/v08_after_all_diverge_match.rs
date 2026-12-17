struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { A, B }
fn f(x: E) -> i32 { let a = D { id: 1 }; let b = a; match x { E::A => return 1, E::B => return 2 }; let c = a; 0 }
fn main() { println!("{}", f(E::A)); }
