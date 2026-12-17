fn f(a: i32, b: i32) -> i32 {
    a + b
}

fn g(c: bool) -> i32 {
    f(1, if c { return 5 } else { 2 })
}

fn main() {
    println!("{}", g(true));
    println!("{}", g(false));
}
