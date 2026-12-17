fn f(c: bool) -> u8 {
    let x = if c { return 9 } else { 255 };
    x
}

fn main() {
    println!("{}", f(false));
    println!("{}", f(true));
}
