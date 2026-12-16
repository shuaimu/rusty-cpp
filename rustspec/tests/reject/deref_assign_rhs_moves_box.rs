fn main() {
    let mut b = Box::new(1);
    *b = {
        let c = b;
        5
    };
}
