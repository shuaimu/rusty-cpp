struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D, D), W }
fn main() { let x = E::V(D { id: 1 }, D { id: 2 }); let a = D { id: 9 }; loop { let b = D { id: 8 }; match x { E::V(m, n) => { let z = D { id: 7 }; break; }, E::W => {} } } println!("{}", 0); }
