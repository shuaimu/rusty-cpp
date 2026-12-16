fn f(c: bool) -> i32 {
    if c { 5 } else { 6 } - 1
}

fn main() {
    println!("{}", f(true));
}
