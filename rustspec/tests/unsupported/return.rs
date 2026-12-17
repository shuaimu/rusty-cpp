fn f(x: i32) -> i32 {
    if x > 0 {
        return 1;
    }
    0
}

fn main() {
    println!("{}", f(5));
}
