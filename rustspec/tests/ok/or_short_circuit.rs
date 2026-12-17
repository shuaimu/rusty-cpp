fn say(b: bool) -> bool {
    println!("{}", b);
    b
}

// `||` skips its right side when the left side is true.
fn main() {
    let x = say(true) || say(false);
    println!("{}", x);
    let y = say(false) || say(true);
    println!("{}", y);
}
