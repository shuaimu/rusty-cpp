fn main() {
    let mut b = Box::new(1);
    let c = b;
    *b += 1;
    println!("{}", *c);
}
