fn main() {
    let x = 3;
    let y = match x {
        _ => 4,
    };
    println!("{}", y);
}
