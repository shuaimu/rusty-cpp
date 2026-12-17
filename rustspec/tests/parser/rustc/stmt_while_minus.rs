// A `while` at the start of a statement ends it: `- x` is the next statement,
// the function's value. Read as a subtraction, `() - x` would not compile.
fn f(x: i64) -> i64 {
    while false {} - x
}

fn g(x: i64) -> i64 {
    for _ in 0..x {} - x * 2
}

fn h(x: i64) -> i64 {
    loop { break } - (x + 1)
}

fn main() {
    println!("{}", f(1));
    println!("{}", g(2));
    println!("{}", h(3));
}
