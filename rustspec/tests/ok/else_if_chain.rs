fn sign(x: i32) -> i32 {
    if x < 0 {
        -1
    } else if x == 0 {
        0
    } else {
        1
    }
}

fn main() {
    println!("{}", sign(-5));
    println!("{}", sign(0));
    println!("{}", sign(5));
}
