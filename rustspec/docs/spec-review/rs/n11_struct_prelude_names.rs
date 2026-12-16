struct Option { a: i32 } struct Vec { a: i32 } struct Some { a: i32 } struct main { a: i32 } struct Copy { a: i32 }
fn main() { let o = Option { a: 1 }; let v = Vec { a: 2 }; let s = Some { a: 3 }; let m = main { a: 4 }; let c = Copy { a: 5 }; println!("{}", o.a + v.a + s.a + m.a + c.a); }
