fn f(x: i32) -> i32 {
    if x > 0 {
        return;
    }
    0
}

fn main() {
    println!("{}", f(1));
}
