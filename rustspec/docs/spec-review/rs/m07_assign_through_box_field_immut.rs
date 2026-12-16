struct S { a: i32 } fn main() { let b = Box::new(S { a: 1 }); b.a = 2; }
