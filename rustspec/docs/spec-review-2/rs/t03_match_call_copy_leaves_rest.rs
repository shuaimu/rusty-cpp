struct D { id: i32 }
impl Drop for D { fn drop(&mut self) { println!("{}", self.id); } }
enum E { V(D, i32), W }
fn mk(n: i32) -> E { if n > 0 { E::V(D { id: n }, 7) } else { E::W } }
fn f() -> i32 { let a = D { id: 10 }; match mk(1) { E::V(_, k) => k, E::W => 0 } }
fn main() { let r = f(); println!("{}", r); }
