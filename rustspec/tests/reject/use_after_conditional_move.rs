struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn eat(d: D) {}

fn main() {
    let c = true;
    let x = D { id: 1 };
    if c {
        eat(x);
    }
    println!("{}", x.id);
}
