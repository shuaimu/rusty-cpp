struct f { a: i32 } fn f() -> i32 { 1 } fn main() { let s = f { a: 2 }; println!("{}", f() + s.a); }
